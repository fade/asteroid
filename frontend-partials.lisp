;;;; SPDX-License-Identifier: AGPL-3.0-or-later
(in-package :asteroid)

(defun find-track-by-title (title)
  "Find a track in the database by its title. Returns track ID or nil.
   Handles 'Artist - Title' format from Icecast metadata."
  (when (and title (not (string= title "Unknown")))
    (handler-case
        (with-db
          ;; Parse 'Artist - Title' format if present
          (let* ((parts (cl-ppcre:split " - " title :limit 2))
                 (has-artist (> (length parts) 1))
                 (artist-part (when has-artist (first parts)))
                 (title-part (if has-artist (second parts) title))
                 (result
                   (if has-artist
                       ;; Search by both artist and title
                       (postmodern:query
                        (:limit
                         (:select '_id
                          :from 'tracks
                          :where (:and (:ilike 'artist (format nil "%~a%" artist-part))
                                       (:ilike 'title (format nil "%~a%" title-part))))
                         1)
                        :single)
                       ;; Fallback: search by title only
                       (postmodern:query
                        (:limit
                         (:select '_id
                          :from 'tracks
                          :where (:ilike 'title (format nil "%~a%" title-part)))
                         1)
                        :single))))
            result))
      (error (e)
        (declare (ignore e))
        nil))))

(defun icecast-stats-xml (icecast-base-url)
  "Fetch a successful Icecast admin statistics response, or return NIL."
  (handler-case
      (multiple-value-bind (response status)
          (drakma:http-request
           (format nil "~a/admin/stats.xml" (string-right-trim "/" icecast-base-url))
           :want-stream nil
           :connection-timeout 5
           :basic-authorization '("admin" "asteroid_admin_2024"))
        (when (and response (eql status 200))
          (if (stringp response)
              response
              (babel:octets-to-string response :encoding :utf-8))))
    ((or usocket:socket-error usocket:ns-error drakma:drakma-error stream-error) (e)
      (log:debug "Icecast at ~a is unreachable: ~a" icecast-base-url e)
      nil)))

(defun icecast-stats-root (xml)
  "Parse an Icecast statistics document, or return NIL for an invalid envelope."
  (when (and xml (search "</icestats>" xml))
    (handler-case
        (let* ((plump:*tag-dispatchers* plump:*xml-tags*)
               (document (plump:parse xml))
               (roots (plump:child-elements document)))
          (when (and (= 1 (length roots))
                     (string= "icestats" (plump:tag-name (aref roots 0))))
            (aref roots 0)))
      (error () nil))))

(defun icecast-station-listeners (root)
  "Read current station-wide connections. Return NIL when the count is unknown."
  (let ((counts (remove-if-not
                 (lambda (node) (string= "listeners" (plump:tag-name node)))
                 (plump:child-elements root))))
    (when (= 1 (length counts))
      (let ((text (string-trim '(#\Space #\Tab #\Return #\Newline)
                               (plump:text (aref counts 0)))))
        (when (and (plusp (length text))
                   (every (lambda (char) (find char "0123456789")) text))
          (parse-integer text))))))

(defun icecast-mount-title (root mount)
  "Read only MOUNT's title, or return Unknown."
  (let* ((source (find-if
                  (lambda (node)
                    (and (string= "source" (plump:tag-name node))
                         (equal (format nil "/~a" mount) (plump:attribute node "mount"))))
                  (plump:child-elements root)))
         (title (when source
                  (find-if (lambda (node) (string= "title" (plump:tag-name node)))
                           (plump:child-elements source)))))
    (if title (plump:text title) "Unknown")))

(defun icecast-now-playing (icecast-base-url &optional (mount "asteroid.mp3"))
  "Return mount metadata and station-wide connections as an alist.
A NIL listener count means unavailable, not zero. Return NIL for offline or
invalid statistics responses."
  (let ((root (icecast-stats-root (icecast-stats-xml icecast-base-url))))
    (when root
      (let ((total-listeners (icecast-station-listeners root))
            (title (icecast-mount-title root mount)))
        (let* ((is-shuffle (string= mount "asteroid-shuffle.mp3"))
               (last-known (if is-shuffle *last-known-track-shuffle* *last-known-track-curated*))
               (stream-type (if is-shuffle :shuffle :curated)))
          (when (and title
                     (not (string= title "Unknown"))
                     (not (equal title last-known)))
            (if is-shuffle
                (setf *last-known-track-shuffle* title)
                (setf *last-known-track-curated* title))
            (add-recently-played (list :title title
                                       :timestamp (get-universal-time))
                                stream-type)))
        `((:listenurl . ,(format nil "~a/~a" *stream-base-url* mount))
          (:title . ,title)
          (:listeners . ,total-listeners)
          (:track-id . ,(find-track-by-title title))
          (:favorite-count . ,(or (get-track-favorite-count title) 1)))))))

(define-api-with-limit asteroid/partial/now-playing (&optional mount) (:limit 120 :timeout 60)
  "Get Partial HTML with live status from Icecast server.
   Optional MOUNT parameter specifies which stream to get metadata from.
   Always polls both streams to keep recently played lists updated."
  (with-error-handling
    (setf (header "Cache-Control") "no-store")
    (let* ((mount-name (or mount "asteroid.mp3"))
           ;; Always poll both streams to keep recently played lists updated
           (dummy-curated (when (not (string= mount-name "asteroid.mp3"))
                            (icecast-now-playing *stream-base-url* "asteroid.mp3")))
           (dummy-shuffle (when (not (string= mount-name "asteroid-shuffle.mp3"))
                            (icecast-now-playing *stream-base-url* "asteroid-shuffle.mp3")))
           (now-playing-stats (icecast-now-playing *stream-base-url* mount-name)))
      (if now-playing-stats
          (let* ((title (cdr (assoc :title now-playing-stats)))
                 (favorite-count (or (get-track-favorite-count title) 0)))
            ;; TODO: it should be able to define a custom api-output for this
            ;; (api-output <clip-parser> :format "html"))
            (setf (header "Content-Type") "text/html")
            (clip:process-to-string
             (load-template "partial/now-playing")
             :stats now-playing-stats
             :track-id (cdr (assoc :track-id now-playing-stats))
             :favorite-count favorite-count))
          (progn
            (setf (header "Content-Type") "text/html")
            (clip:process-to-string
             (load-template "partial/now-playing")
             :connection-error t
             :stats nil))))))

(define-api-with-limit asteroid/partial/now-playing-inline (&optional mount) (:limit 120 :timeout 60)
  "Get inline text with now playing info (for admin dashboard and widgets).
   Optional MOUNT parameter specifies which stream to get metadata from."
  (with-error-handling
    (let* ((mount-name (or mount "asteroid.mp3"))
           (now-playing-stats (icecast-now-playing *stream-base-url* mount-name)))
      (if now-playing-stats
          (progn
            (setf (header "Content-Type") "text/plain")
            (cdr (assoc :title now-playing-stats)))
          (progn
            (setf (header "Content-Type") "text/plain")
            "Stream Offline")))))

(define-api-with-limit asteroid/partial/now-playing-json (&optional mount) (:limit 120 :timeout 60)
  "Get JSON with now playing info including track ID for favorites.
   Optional MOUNT parameter specifies which stream to get metadata from."
  ;; Register web listener for geo stats (keeps listener active during playback)
  (register-web-listener)
  (with-error-handling
    (let* ((mount-name (or mount "asteroid.mp3"))
           (now-playing-stats (icecast-now-playing *stream-base-url* mount-name)))
      (if now-playing-stats
          (let* ((title (cdr (assoc :title now-playing-stats)))
                 (favorite-count (or (get-track-favorite-count title) 0))
                 (parsed (parse-track-title title))
                 (artist (getf parsed :artist))
                 (song (getf parsed :song))
                 (search-url (generate-music-search-url artist song)))
            (api-output `(("status" . "success")
                          ("title" . ,title)
                          ("listeners" . ,(cdr (assoc :listeners now-playing-stats)))
                          ("track_id" . ,(cdr (assoc :track-id now-playing-stats)))
                          ("favorite_count" . ,favorite-count)
                          ("search_url" . ,search-url))))
          (api-output `(("status" . "offline")
                        ("title" . "Stream Offline")
                        ("track_id" . nil)))))))

(define-api-with-limit asteroid/channel-name () (:limit 180 :timeout 60)
  "Get the current curated channel name for live updates.
   Returns JSON with the channel name from the current playlist's PHASE header."
  (with-error-handling
    (api-output `(("channel_name" . ,(get-curated-channel-name))))))
