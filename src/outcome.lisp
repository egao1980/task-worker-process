(in-package #:task-worker-process)

;;; 0.3.0 outcome rules (issue #2). The file header of supervisor.lisp
;;; (Outcomes) maps a reaped child's observations to one outcome, in order.
;;; That order is a logic-protocol program (rule rules-and-logic): each rule
;;; names a candidate outcome with its rank, and the outcome is the candidate
;;; no lower rank outranks. %CLASSIFY in supervisor.lisp turns the outcome
;;; into its action and detail line.
;;;
;;; Observations (base facts, only ever :ASSUMEd):
;;;   (killed K)             K the first kill cause: :lost :shutdown :protocol
;;;                          :timeout :cancel
;;;   (release-on-shutdown)  the supervisor's shutdown mode is :release
;;;   (cancel-requested)     the cancel deadline was set
;;;   (exit-code N)          the reaped exit code (an integer)
;;;   (final F)              the final frame's head: :result or :error
;;;   (heap-flag)            the :error frame says :heap-exhausted
;;;   (heap-log)             the log holds a heap-exhaustion pattern
;;;
;;; Rank  outcome            when
;;;   1   :lost              (killed :lost)
;;;   2   :released          (killed :shutdown), (release-on-shutdown)
;;;   3   :cancel            (cancel-requested)
;;;   4   :complete          (exit-code 0), (final :result)
;;;   5   :protocol-error    (killed :protocol)
;;;   6   :timeout           (killed :timeout)
;;;   7   :shutdown          (killed :shutdown)
;;;   8   :heap-exhausted    (final :error), (heap-flag); or (heap-log)
;;;   9   :handler-error     (final :error)
;;;  10   :signal            exit code > 128
;;;  11   :exit              exit code /= 0
;;;  12   :no-result         always
;;;
;;; The program is built once and only read (:ASSUME), so job threads share
;;; it without a lock (logic-protocol's thread contract).

(defparameter +outcome-rules+
  '(("lost" (rule (candidate 1 :lost) :- (killed :lost)))
    ("released" (rule (candidate 2 :released) :- (killed :shutdown) (release-on-shutdown)))
    ("cancel" (rule (candidate 3 :cancel) :- (cancel-requested)))
    ("complete" (rule (candidate 4 :complete) :- (exit-code 0) (final :result)))
    ("protocol-error" (rule (candidate 5 :protocol-error) :- (killed :protocol)))
    ("timeout" (rule (candidate 6 :timeout) :- (killed :timeout)))
    ("shutdown" (rule (candidate 7 :shutdown) :- (killed :shutdown)))
    ("heap-exhausted-frame" (rule (candidate 8 :heap-exhausted) :- (final :error) (heap-flag)))
    ("heap-exhausted-log" (rule (candidate 8 :heap-exhausted) :- (heap-log)))
    ("handler-error" (rule (candidate 9 :handler-error) :- (final :error)))
    ("signal" (rule (candidate 10 :signal) :- (exit-code ?c) (> ?c 128)))
    ("exit" (rule (candidate 11 :exit) :- (exit-code ?c) (/= ?c 0)))
    ("no-result" (rule (candidate 12 :no-result)))
    ("outranked" (rule (outranked ?r) :- (candidate ?r ?o) (candidate ?q ?p) (< ?q ?r)))
    ("outcome" (rule (outcome ?o) :- (candidate ?r ?o) (not (outranked ?r)))))
  "(NAME FORM) per rule of the outcome program (file header).")

(defvar *outcome-program* nil
  "The outcome program, built on first use (%OUTCOME-PROGRAM).")

(defvar *outcome-program-lock* (bt:make-lock "task-worker-process outcome rules"))

(defun %outcome-program ()
  (or *outcome-program*
      (bt:with-lock-held (*outcome-program-lock*)
        (or *outcome-program*
            (setf *outcome-program*
                  (logic-protocol:make-program
                   :rules (loop for (name form) in +outcome-rules+
                                collect (logic-protocol:parse-rule form :name name))))))))

(defun %outcome-facts (&key killed release-on-shutdown cancel-requested
                         exit-code final heap-flag heap-log)
  "The observation facts (file header) for these values."
  (append (and killed (list (list 'killed killed)))
          (and release-on-shutdown (list '(release-on-shutdown)))
          (and cancel-requested (list '(cancel-requested)))
          (and (integerp exit-code) (list (list 'exit-code exit-code)))
          (and (member final '(:result :error)) (list (list 'final final)))
          (and heap-flag (list '(heap-flag)))
          (and heap-log (list '(heap-log)))))

(defun %decide-outcome (facts)
  "→ the outcome keyword for the observation FACTS, and its proof (a
LOGIC-PROTOCOL:PROOF of (OUTCOME keyword))."
  (let* ((program (%outcome-program))
         (answers (logic-protocol:query program '(outcome ?o) :assume facts))
         (outcome (cdr (assoc '?o (first answers)))))
    (assert (and outcome (null (rest answers))) ()
            "outcome rules: expected one outcome for ~s, got ~s" facts answers)
    (values outcome
            (logic-protocol:explain program (list 'outcome outcome) :assume facts))))
