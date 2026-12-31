;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; tests/stream-config.lisp
;;;;
;;;; Behavioural tests for safe stream-URL scheme diagnostics.

(in-package :asteroid-tests)

(defun run-check-stream-url-scheme-with-env (bindings)
  "Return safe scheme events at the debug threshold for the supplied environment."
  (call-with-env-vars bindings
    (lambda ()
      (with-env-vars (("ASTEROID_LOG_LEVEL" "debug"))
        (nth-value 0 (call-capturing-operational-event #'asteroid::check-stream-url-scheme))))))

(define-test check-stream-url-scheme/match
  (let ((out (run-check-stream-url-scheme-with-env
              '(("STATION_URL" . "https://user:station-CANARY@station.invalid")
                ("ASTEROID_STREAM_URL" . "https://user:stream-CANARY@stream.invalid")))))
    (true (search "severity=debug component=stream event=stream.scheme reason=match" out))
    (false (search "CANARY" out))
    (is = 1 (count #\Newline out))))

(define-test check-stream-url-scheme/mismatch
  (let ((out (run-check-stream-url-scheme-with-env
              '(("STATION_URL" . "https://user:station-CANARY@station.invalid")
                ("ASTEROID_STREAM_URL" . "http://user:stream-CANARY@stream.invalid")))))
    (true (search "severity=warn component=stream event=stream.scheme reason=mismatch" out))
    (false (search "CANARY" out))
    (is = 1 (count #\Newline out))))

(define-test check-stream-url-scheme/either-unset
  "When STATION_URL or ASTEROID_STREAM_URL is unset, no-op (no output)."
  ;; STATION_URL unset
  (let ((out (run-check-stream-url-scheme-with-env
              '(("STATION_URL" . nil)
                ("ASTEROID_STREAM_URL" . "http://ice.asteroid.radio")))))
    (false (search "WARNING"        out))
    (false (search "schemes match"  out)))
  ;; ASTEROID_STREAM_URL unset
  (let ((out (run-check-stream-url-scheme-with-env
              '(("STATION_URL" . "https://asteroid.radio")
                ("ASTEROID_STREAM_URL" . nil)))))
    (false (search "WARNING"        out))
    (false (search "schemes match"  out)))
  ;; both unset
  (let ((out (run-check-stream-url-scheme-with-env
              '(("STATION_URL" . nil)
                ("ASTEROID_STREAM_URL" . nil)))))
    (is equal "" out)))

(define-test check-stream-url-scheme/malformed
  (dolist (bindings
           '((("STATION_URL" . "station-CANARY")
              ("ASTEROID_STREAM_URL" . "https://stream.invalid"))
             (("STATION_URL" . "https://station.invalid")
              ("ASTEROID_STREAM_URL" . "stream-CANARY"))))
    (let ((out (run-check-stream-url-scheme-with-env bindings)))
      (true (search "severity=warn component=stream event=stream.scheme reason=malformed" out))
      (false (search "CANARY" out))
      (is = 1 (count #\Newline out)))))
