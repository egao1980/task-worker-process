(in-package #:task-worker-process/tests)

;;; 0.3.0: the outcome rules (src/outcome.lisp, issue #2).

(defun %old-classify (why release cancel code final flag heap-log)
  "0.2.0's ordered COND in %CLASSIFY, kept as the oracle."
  (cond ((eq why :lost) :lost)
        ((and (eq why :shutdown) release) :released)
        (cancel :cancel)
        ((and (eql code 0) (eq final :result)) :complete)
        ((eq why :protocol) :protocol-error)
        ((eq why :timeout) :timeout)
        ((eq why :shutdown) :shutdown)
        ((or (and (eq final :error) flag) heap-log) :heap-exhausted)
        ((eq final :error) :handler-error)
        ((and code (> code 128)) :signal)
        ((and code (/= code 0)) :exit)
        (t :no-result)))

(defun %new-classify (why release cancel code final flag heap-log)
  (w::%decide-outcome
   (w::%outcome-facts :killed why :release-on-shutdown release
                      :cancel-requested cancel :exit-code code :final final
                      :heap-flag (and (eq final :error) flag) :heap-log heap-log)))

(deftest outcome-rules-match-the-old-cond
  (let ((cases 0) (mismatches '()))
    (dolist (why '(nil :lost :shutdown :protocol :timeout :cancel))
      (dolist (release '(nil t))
        (dolist (cancel '(nil t))
          (dolist (code '(nil 0 1 7 128 129 137 255))
            (dolist (final '(nil :result :error))
              (dolist (flag '(nil t))
                (dolist (heap-log '(nil t))
                  (incf cases)
                  (let ((old (%old-classify why release cancel code final flag heap-log))
                        (new (%new-classify why release cancel code final flag heap-log)))
                    (unless (eq old new)
                      (push (list why release cancel code final flag heap-log old new)
                            mismatches))))))))))
    (ok (= 2304 cases))
    (ok (null mismatches) (format nil "mismatches: ~s" (reverse mismatches)))))

(defun %rule-names (proof)
  (mapcar #'logic-protocol:rule-name (logic-protocol:proof-rules proof)))

(deftest outcome-proof-explains-the-reason
  (multiple-value-bind (outcome proof)
      (%new-classify :timeout nil nil 137 nil nil nil)
    (ok (eq :timeout outcome))
    (ok (typep proof 'logic-protocol:proof))
    (ok (equal '(w::outcome :timeout) (logic-protocol:proof-fact proof)))
    (ok (member "timeout" (%rule-names proof) :test #'equal)
        "the timeout rule decided")
    (ok (member '(w::killed :timeout) (logic-protocol:proof-base-facts proof) :test #'equal)
        "from the kill cause")
    (ok (not (member "signal" (%rule-names proof) :test #'equal))
        "the signal candidate (exit code 137) is outranked, not used")))

(deftest child-failure-carries-the-proof
  (let* ((queue (%queue))
         (seen nil)
         (s (%supervisor queue :lisp-command (%fake :code 7)
                               :on-child-failure (lambda (c) (setf seen c)))))
    (%submit queue :echo)
    (w:run-next-job s)
    (ok (typep seen 'w:child-failure))
    (when (typep seen 'w:child-failure)
      (let ((proof (w:child-failure-proof seen)))
        (ok (typep proof 'logic-protocol:proof))
        (ok (equal '(w::outcome :exit) (logic-protocol:proof-fact proof)))
        (ok (member '(w::exit-code 7) (logic-protocol:proof-base-facts proof)
                    :test #'equal)
            "why :exit: the exit code")))))
