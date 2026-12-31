;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid-tests)

;; These are synthetic protocol examples, not recorded Icecast responses.
(defparameter *synthetic-station-stats*
  "<?xml version=\"1.0\"?><icestats><source mount=\"/asteroid.mp3\"><listeners>2</listeners><title>Curated &amp; title</title></source><source mount=\"/asteroid.aac\"><listeners>3</listeners><title>AAC title</title></source><source mount=\"/asteroid-low.mp3\"><listeners>1</listeners></source><source mount=\"/asteroid-shuffle.mp3\"><listeners>4</listeners><title>Shuffle title</title></source><listener_connections>999</listener_connections><listener_peak>88</listener_peak><listeners>10</listeners></icestats>")

(defmacro with-synthetic-icecast ((body &optional (status 200)) &body forms)
  "Run FORMS with synthetic HTTP data and isolated track-history boundaries."
  `(let ((asteroid::*last-known-track-curated* nil)
         (asteroid::*last-known-track-shuffle* nil))
     (with-stubbed-functions
         ((drakma:http-request
            (lambda (&rest args) (declare (ignore args)) (values ,body ,status)))
          (asteroid::find-track-by-title (lambda (title) (declare (ignore title)) nil))
          (asteroid::get-track-favorite-count (lambda (title) (declare (ignore title)) 0))
          (asteroid::add-recently-played (lambda (&rest args) (declare (ignore args))))
          (asteroid::register-web-listener (lambda () nil))
          (asteroid::fixed-window-check (lambda (&rest args) (declare (ignore args)) (values t 0)))
          (asteroid::asteroid-root (lambda () (asdf:system-source-directory :asteroid))))
       ,@forms)))

(defun write-now-playing-test-assets (directory)
  "Write emitted JavaScript and partial HTML from synthetic HTTP input to DIRECTORY."
  (ensure-directories-exist (merge-pathnames "front-page.js" directory))
  (with-open-file (out (merge-pathnames "front-page.js" directory)
                       :direction :output :if-exists :supersede)
    (write-string (asteroid::generate-front-page-js) out))
  (loop for (name xml status)
          in (list (list "ten" *synthetic-station-stats* 200)
                   (list "zero" "<icestats><listeners>0</listeners></icestats>" 200)
                   (list "unavailable" "<html>Access denied</html>" 401))
        do (with-synthetic-icecast (xml status)
             (let ((radiance:*request*
                     (make-instance 'radiance:request
                                    :uri (radiance:make-uri :path "api/asteroid/partial/now-playing")
                                    :http-method :get))
                   (radiance:*response* (make-instance 'radiance:response)))
               (with-open-file (out (merge-pathnames (format nil "~a.html" name) directory)
                                    :direction :output :if-exists :supersede)
                 (write-string
                  (radiance:call-api "asteroid/partial/now-playing" "asteroid.aac") out)))))
  directory)

(defun partial-listener-text ()
  "Call the normal HTML partial API and read its displayed listener value."
  (let* ((radiance:*request*
           (make-instance 'radiance:request
                          :uri (radiance:make-uri :path "api/asteroid/partial/now-playing")
                          :http-method :get))
         (radiance:*response* (make-instance 'radiance:response))
         (html (radiance:call-api "asteroid/partial/now-playing" "asteroid.aac"))
         (document (plump:parse html))
         (node (find-if (lambda (node) (equal "current-listeners" (plump:attribute node "id")))
                        (plump:get-elements-by-tag-name document "span"))))
    (is string= "no-store" (radiance:header "Cache-Control" radiance:*response*))
    (true node)
    (when node (plump:text node))))

(define-test now-playing/station-count-is-independent-of-selected-mount
  (with-synthetic-icecast (*synthetic-station-stats*)
    (dolist (entry '(("asteroid.mp3" . "Curated & title")
                     ("asteroid.aac" . "AAC title")
                     ("asteroid-low.mp3" . "Unknown")
                     ("asteroid-shuffle.mp3" . "Shuffle title")))
      (let ((stats (asteroid::icecast-now-playing "http://icecast.invalid" (car entry))))
        (is = 10 (cdr (assoc :listeners stats)))
        (is equal (cdr entry) (cdr (assoc :title stats)))))
    (is equal "10" (partial-listener-text))))

(define-test now-playing/zero-unavailable-and-recovery
  (dolist (case '(("<icestats><listeners>0</listeners></icestats>" 200 "0")
                  ("<icestats><source mount=\"/asteroid.aac\"><listeners>5</listeners></source></icestats>" 200 "Unavailable")
                  ("<icestats><listeners>bad</listeners></icestats>" 200 "Unavailable")
                  ("<icestats><listeners>-1</listeners></icestats>" 200 "Unavailable")
                  ("<icestats><listeners>2x</listeners></icestats>" 200 "Unavailable")
                  ("<icestats><listeners>2</listeners><listeners>3</listeners></icestats>" 200 "Unavailable")
                  ("<icestats><listeners>9</listeners>" 200 "Unavailable")
                  ("<html>Access denied</html>" 200 "Unavailable")
                  ("<icestats><listeners>9</listeners></icestats>" 401 "Unavailable")
                  ("<icestats><listeners>9</listeners></icestats>" 503 "Unavailable")
                  ("<icestats><listeners> 12 </listeners></icestats>" 200 "12")))
    (with-synthetic-icecast ((first case) (second case))
      (is equal (third case) (partial-listener-text))))
  (with-synthetic-icecast (*synthetic-station-stats*)
    (with-stubbed-functions
        ((drakma:http-request
           (lambda (&rest args) (declare (ignore args)) (error 'end-of-file))))
      (is equal "Unavailable" (partial-listener-text)))))

(define-test now-playing/configured-http-url-and-response-status
  (let ((seen nil))
    (with-stubbed-functions
        ((drakma:http-request
           (lambda (url &rest args)
             (push (cons url args) seen)
             (values (babel:string-to-octets "<icestats><listeners>0</listeners></icestats>") 200))))
      (is equal "<icestats><listeners>0</listeners></icestats>"
          (asteroid::icecast-stats-xml "https://ice.example.invalid/radio/"))
      (is equal "https://ice.example.invalid/radio/admin/stats.xml" (caar seen))
      (is = 5 (getf (cdar seen) :connection-timeout)))
    (dolist (status '(301 401 404 500))
      (with-stubbed-functions
          ((drakma:http-request
             (lambda (&rest args)
               (declare (ignore args))
               (values "<icestats><listeners>0</listeners></icestats>" status))))
        (false (asteroid::icecast-stats-xml "http://ice.example.invalid"))))))

(define-test now-playing/initial-pages-receive-station-statistics
  (with-synthetic-icecast (*synthetic-station-stats*)
    (dolist (page '(asteroid::front-page asteroid::front-page-content))
      (let ((radiance:*request* (make-instance 'radiance:request
                                              :uri (radiance:make-uri :path "")
                                              :http-method :get))
            (radiance:*response* (make-instance 'radiance:response))
            (renders 0))
        (with-stubbed-functions
            ((asteroid::get-curated-channel-name (lambda () "Curated"))
             (asteroid::load-template (lambda (name) (declare (ignore name)) :front-template))
             (clip:process-to-string
               (lambda (template &rest args)
                 (is eq :front-template template)
                 (is = 10 (cdr (assoc :listeners (getf args :stats))))
                 (incf renders)
                 "rendered")))
          (is equal "rendered"
              (funcall (radiance:dispatch-function (radiance:uri-dispatcher page))))
          (is = 1 renders))))))
