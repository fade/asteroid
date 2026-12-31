;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid-tests)

(defun wait-for-poller-exit (thread)
  "Wait up to two seconds for THREAD to finish."
  (loop repeat 200
        until (not (bt:thread-alive-p thread))
        do (sleep 0.01))
  (not (bt:thread-alive-p thread)))

(define-test stats-poller/wakes-from-long-interval
  (let ((interval asteroid::*stats-polling-interval*)
        (polled (bt:make-semaphore)))
    (unwind-protect
         (with-stubbed-functions
             ((asteroid::poll-and-store-stats
                (lambda () (bt:signal-semaphore polled))))
           (setf asteroid::*stats-polling-interval* 60)
           (true (asteroid::start-stats-polling))
           (true (bt:wait-on-semaphore polled :timeout 2))
           (let ((thread asteroid::*stats-polling-thread*)
                 (start (get-internal-real-time)))
             (sleep 0.05)
             (true (asteroid::stop-stats-polling))
             (false (bt:thread-alive-p thread))
             (true (< (/ (- (get-internal-real-time) start)
                         internal-time-units-per-second) 2))
             (false asteroid::*stats-polling-thread*))
           (true (asteroid::start-stats-polling))
           (true (bt:wait-on-semaphore polled :timeout 2))
           (true (asteroid::stop-stats-polling))
           (true (asteroid::stop-stats-polling)))
      (asteroid::stop-stats-polling)
      (setf asteroid::*stats-polling-interval* interval))))

(define-test stats-poller/slow-poll-prevents-overlap
  (let ((entered (bt:make-semaphore))
        (release (bt:make-semaphore))
        (calls 0)
        (thread nil))
    (unwind-protect
         (with-stubbed-functions
             ((asteroid::poll-and-store-stats
                (lambda ()
                  (incf calls)
                  (bt:signal-semaphore entered)
                  (bt:wait-on-semaphore release))))
           (true (asteroid::start-stats-polling))
           (setf thread asteroid::*stats-polling-thread*)
           (true (bt:wait-on-semaphore entered :timeout 2))
           (let ((start (get-internal-real-time)))
             (false (asteroid::stop-stats-polling))
             (true (< (/ (- (get-internal-real-time) start)
                         internal-time-units-per-second) 6)))
           (is eq thread asteroid::*stats-polling-thread*)
           (fail (asteroid::start-stats-polling) error)
           (is = 1 calls)
           (is eq thread asteroid::*stats-polling-thread*)
           (bt:signal-semaphore release)
           (true (wait-for-poller-exit thread))
           (true (asteroid::stop-stats-polling))
           (false asteroid::*stats-polling-thread*))
      (bt:signal-semaphore release)
      (when thread (wait-for-poller-exit thread))
      (asteroid::stop-stats-polling))))

(define-test scheduler/persistence-binds-upsert-parameters
  ;; Database calls below are unit doubles, not captured PostgreSQL output.
  (let ((prepared nil)
        (executed nil))
    (with-stubbed-functions
        ((asteroid::get-db-connection-params (lambda () nil))
         (postmodern:connect (lambda (&rest args) (declare (ignore args)) nil))
         (postmodern:disconnect (lambda (&rest args) (declare (ignore args))))
         (cl-postgres:prepare-query
           (lambda (connection name sql &optional parameters)
             (declare (ignore connection name))
             (push (list sql parameters) prepared)))
         (cl-postgres:exec-prepared
           (lambda (connection name parameters &optional reader)
             (declare (ignore connection name reader))
             (push parameters executed)
             nil)))
      (true (asteroid::save-schedule-entry-to-db 6 "first's.m3u"))
      (true (asteroid::save-schedule-entry-to-db 6 "second.m3u"))
      (is equal '((6 "second.m3u") (6 "first's.m3u")) executed)
      (is = 2 (length prepared))
      (dolist (entry prepared)
        (true (search "ON CONFLICT (hour) DO UPDATE" (first entry)))
        (true (search "playlist = EXCLUDED.playlist" (first entry)))
        (true (search "NOW()" (first entry)))
        (false (search "first's" (first entry))))
      (with-stubbed-functions
          ((cl-postgres:prepare-query
             (lambda (&rest args)
               (declare (ignore args))
               (error "Synthetic database failure"))))
        (fail (asteroid::save-schedule-entry-to-db 6 "failed.m3u") error)))))

(define-test scheduler/persistence-failure-keeps-memory-and-cron
  (let ((asteroid::*playlist-schedule* '((6 . "old.m3u")))
        (asteroid::*scheduler-running* t)
        (registered nil))
    (with-stubbed-functions
        ((asteroid::save-schedule-entry-to-db
           (lambda (&rest args) (declare (ignore args)) (error "Synthetic save failure")))
         (asteroid::register-cron-job-for-hour
           (lambda (&rest args) (push args registered))))
      (fail (asteroid::add-scheduled-playlist 6 "new.m3u") error)
      (is equal '((6 . "old.m3u")) asteroid::*playlist-schedule*)
      (false registered))))

(defclass tag-only-audio ()
  ((audio-streams::duration :initform 12)
   (audio-streams::bit-rate :initform 128)))

(define-test media/text-tags-survive-unavailable-technical-readers
  ;; A synthetic object reproduces slots without corresponding functions.
  (let* ((path (asdf:system-relative-pathname :asteroid "stream-media.lisp"))
         (audio (make-instance 'tag-only-audio)))
    (with-stubbed-functions
        ((audio-streams:open-audio-file (lambda (&rest args) (declare (ignore args)) audio))
         (abstract-tag:title (lambda (file) (declare (ignore file)) "Tagged title"))
         (abstract-tag:artist (lambda (file) (declare (ignore file)) "Tagged artist"))
         (abstract-tag:album (lambda (file) (declare (ignore file)) "Tagged album")))
      (let ((metadata (asteroid::extract-metadata-with-taglib path)))
        (is equal "Tagged title" (getf metadata :title))
        (is equal "Tagged artist" (getf metadata :artist))
        (is equal "Tagged album" (getf metadata :album))
        (is = 0 (getf metadata :duration))
        (is = 0 (getf metadata :bitrate))
        (true (plusp (getf metadata :size))))
      (with-stubbed-functions
          ((abstract-tag:title (lambda (file) (declare (ignore file)) nil))
           (abstract-tag:artist (lambda (file) (declare (ignore file)) nil))
           (abstract-tag:album (lambda (file) (declare (ignore file)) nil)))
        (let ((metadata (asteroid::extract-metadata-with-taglib path)))
          (is equal "stream-media" (getf metadata :title))
          (is equal "Unknown Artist" (getf metadata :artist))
          (is equal "Unknown Album" (getf metadata :album)))))
    (with-stubbed-functions
        ((audio-streams:open-audio-file
           (lambda (&rest args) (declare (ignore args)) (error "Synthetic parser failure"))))
      (let ((metadata (asteroid::extract-metadata-with-taglib path)))
        (is equal "stream-media" (getf metadata :title))
        (is = 0 (getf metadata :duration))))))
