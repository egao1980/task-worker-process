(in-package #:task-worker-process/tests)

;;; 0.2.0: errors that end a job thread or a claim reach ON-JOB-ERROR (#3);
;;; the heap exhaustion log check is per child implementation (#4).

(defclass %flaky-queue (q:in-memory-job-queue)
  ((fail-on :initarg :fail-on :reader %flaky-fail-on)
   (failures :initform 0 :accessor %flaky-failures))
  (:documentation "An in-memory queue whose FAIL-ON operation (:FAIL-JOB or
   :CLAIM-JOB, the latter once) signals a plain TASK-ERROR."))

(defun %flaky-queue (fail-on)
  (let ((queue (make-instance '%flaky-queue :fail-on fail-on
                                            :journal (q:make-in-memory-journal))))
    (q:define-resource-class queue :tiny :limit 4)
    queue))

(defmethod q:fail-job :before ((queue %flaky-queue) id worker &key &allow-other-keys)
  (declare (ignore id worker))
  (when (eq :fail-job (%flaky-fail-on queue))
    (error 'q:task-error :message "the store is gone")))

(defmethod q:claim-job :before ((queue %flaky-queue) worker &key &allow-other-keys)
  (declare (ignore worker))
  (when (and (eq :claim-job (%flaky-fail-on queue))
             (zerop (%flaky-failures queue)))
    (incf (%flaky-failures queue))
    (error 'q:task-error :message "claim failed once")))

(deftest job-thread-error-reaches-on-job-error
  (let* ((queue (%flaky-queue :fail-job))
         (lock (bt:make-lock))
         (seen '())
         (s (%supervisor queue :lisp-command (%fake :code 7)
                               :on-job-error (lambda (c id)
                                               (bt:with-lock-held (lock)
                                                 (push (list c id) seen)))))
         (id (%submit queue :echo :resource-class :tiny)))
    (w:start-supervisor s)
    (ok (%wait-until (lambda () (bt:with-lock-held (lock) seen)) :timeout 30))
    (let ((entry (bt:with-lock-held (lock) (first seen))))
      (ok (typep (first entry) 'q:task-error))
      (ok (search "the store is gone" (princ-to-string (first entry))))
      (ok (equal id (second entry)) "the job id is passed"))
    (ok (eq :running (w:supervisor-state s)) "the claim loop keeps running")))

(deftest claim-error-reaches-on-job-error
  (let* ((queue (%flaky-queue :claim-job))
         (lock (bt:make-lock))
         (seen '())
         (s (%supervisor queue :lisp-command (%fake :code 7)
                               :on-job-error (lambda (c id)
                                               (bt:with-lock-held (lock)
                                                 (push (list c id) seen)))))
         (id (%submit queue :echo :resource-class :tiny)))
    (w:start-supervisor s)
    (ok (%wait-until (lambda () (member (%state queue id) '(:failed :completed)))
                     :timeout 30)
        "the claim is retried and the job runs")
    (let ((entries (bt:with-lock-held (lock) seen)))
      (ok (= 1 (length entries)))
      (ok (typep (first (first entries)) 'q:task-error))
      (ok (null (second (first entries))) "a claim has no job id"))))

(deftest job-state-error-is-not-reported
  ;; a lost job (canceled with :FORCE T while running) ends quietly
  (let* ((queue (%queue))
         (lock (bt:make-lock))
         (seen '())
         (s (%supervisor queue :on-job-error (lambda (c id)
                                               (bt:with-lock-held (lock)
                                                 (push (list c id) seen)))))
         (id (%submit queue :sleep :resource-class :tiny)))
    (w:start-supervisor s)
    (ok (%wait-until (lambda () (eq :running (%state queue id))) :timeout 30))
    (q:cancel-job queue id :force t)
    (ok (%wait-until (lambda () (null (w:supervisor-running-jobs s))) :timeout 30))
    (ok (null (bt:with-lock-held (lock) seen)))))

(deftest default-job-error-report-goes-to-error-output
  (let* ((queue (%queue))
         (s (%supervisor queue :worker-id "w-1"))
         (text (with-output-to-string (*error-output*)
                 (w::%report-job-error s (make-condition 'q:task-error :message "boom") "job-9")
                 (w::%report-job-error s (make-condition 'q:task-error :message "down") nil))))
    (ok (search "w-1: job job-9: task error: boom" text))
    (ok (search "w-1: claim: task error: down" text))))

(deftest failing-on-job-error-is-ignored
  (let* ((queue (%queue))
         (s (%supervisor queue :on-job-error (lambda (c id)
                                               (declare (ignore c id))
                                               (error "hook broke")))))
    (ok (null (w::%report-job-error s (make-condition 'q:task-error) nil)))))

(deftest on-job-error-and-child-implementation-are-checked
  (let ((queue (%queue)))
    (ok (signals (w:make-process-supervisor queue (%registry) :on-job-error 3)
                 'w:worker-configuration-error))
    (ok (signals (w:make-process-supervisor queue (%registry) :child-implementation "sbcl")
                 'w:worker-configuration-error))))

(deftest heap-exhausted-log-patterns-per-implementation
  (ok (equal '("Heap exhausted") (w:heap-exhausted-log-patterns :sbcl)))
  (ok (null (w:heap-exhausted-log-patterns :ccl)))
  (ok (null (w:heap-exhausted-log-patterns nil))))

(deftest heap-log-check-follows-child-implementation
  (let* ((queue (%queue))
         (say "Heap exhausted, game over.")
         (sbcl (%supervisor queue :lisp-command (%fake :say say :code 1)))
         (none (%supervisor queue :lisp-command (%fake :say say :code 1)
                                  :child-implementation nil))
         (a (%submit queue :echo :resource-class :tiny)))
    (w:run-next-job sbcl)
    (ok (%contains (%failure queue a) "child failure (heap-exhausted)"))
    (let ((b (%submit queue :echo :resource-class :tiny)))
      (w:run-next-job none)
      (ok (%contains (%failure queue b) "child failure (exit)" "exited with code 1")
          "NIL: the log is not searched, the frame decides"))))
