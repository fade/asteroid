;; -*-lisp-*-
;;;; SPDX-License-Identifier: AGPL-3.0-or-later
;;;; asteroid-tests.asd

(asdf:defsystem #:asteroid-tests
  :description "Unit tests for asteroid. Kept as a separate system so the test
framework dependency doesn't bloat the production binary."
  :author "Brian O'Reilly <fade@deepsky.com>"
  :license "AGPL-3.0-or-later"
  :serial t
  :version "1.0.0"
  :depends-on (:asteroid
               :parachute)
  :pathname "tests/"
  :components ((:file "package")
               (:file "url-helpers")
               (:file "stream-config")
               (:file "scheduler")
               (:file "stats-media-persistence")
               (:file "now-playing")
               (:file "icecast-http")
               (:file "operational-events")
               (:file "authorization")
               (:file "registration")
               (:file "account-security")
               (:file "signup-admission")
               (:file "account-sessions"))
  :perform (asdf:test-op (op c)
             (uiop:symbol-call :parachute :test :asteroid-tests)))

(asdf:defsystem "asteroid-tests/postgres"
  :description "Admission tests requiring an explicitly marked disposable PostgreSQL database."
  :license "AGPL-3.0-or-later"
  :depends-on ("asteroid-tests")
  :serial t
  :pathname "tests/"
  :components ((:file "signup-admission-postgres")
               (:file "account-lifecycle-postgres")
               (:file "account-administration-postgres"))
  :perform (asdf:test-op (op c)
             (uiop:symbol-call :parachute :test :asteroid-tests)))
