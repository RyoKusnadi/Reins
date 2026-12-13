------------------------------ MODULE ModelE1 -------------------------------
(* Part E1, guarded design. One job. The board routes the app gains:       *)
(* Enqueue, Park, Try again (Reset) and Drop, next to the Merge button and *)
(* the night-run queue. The git merge is never one step: a merge first     *)
(* claims the job (status merging), then touches main, then records done.  *)
(* Enqueue runs its guard and its write in one board lock section.         *)
EXTENDS Naturals

VARIABLES status, by, stage, live, lockOk, stopRec

(* stopRec is what the state file says about the last stop. A kind file is   *)
(* written by the autopilot. A legacy file has only the status text, and a   *)
(* missing file has nothing. Sign 3 is the truth that the file may not show. *)
Sign3 == stopRec \in {"kind3", "legacy3", "missing3"}
(* Try again fails closed: only a file that says sign 1 or 2 passes. *)
Retryable == stopRec = "kind2"

vars == <<status, by, stage, live, lockOk, stopRec>>

TypeOK == /\ status \in {"inbox", "ready", "paused", "verified", "merge_queue", "merging", "done", "parked", "dropped"}
          /\ by \in {"none", "button", "queue"}
          /\ stage \in {"idle", "claimed", "merged"}
          /\ live \in 0..3
          /\ lockOk \in BOOLEAN
          /\ stopRec \in {"none", "kind2", "kind3", "legacy2", "legacy3", "missing2", "missing3"}

Init == /\ status \in {"inbox", "ready"} /\ by = "none" /\ stage = "idle"
        /\ live = 0 /\ lockOk = TRUE /\ stopRec = "none"

Promote == /\ status = "inbox" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

Verify == /\ status = "ready" /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

Pause == /\ status = "ready" /\ status' = "paused" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

Wake == /\ status = "paused" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

ButtonClaim == /\ stage = "idle" /\ status = "verified" /\ lockOk
               /\ status' = "merging" /\ by' = "button" /\ stage' = "claimed"
               /\ UNCHANGED <<live, lockOk, stopRec>>

ButtonGit == /\ stage = "claimed" /\ status = "merging" /\ by = "button" /\ lockOk
             /\ live' = live + 1 /\ stage' = "merged"
             /\ UNCHANGED <<status, by, lockOk, stopRec>>

ButtonGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "button"
                  /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                  /\ UNCHANGED <<live, lockOk, stopRec>>

ButtonRecord == /\ stage = "merged" /\ status = "merging" /\ by = "button"
                /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
                /\ UNCHANGED <<live, lockOk, stopRec>>

(* The Enqueue route: the guard and the write are one step under the board lock. *)
Enqueue == /\ status = "verified" /\ lockOk
           /\ status' = "merge_queue" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

QueueClaim == /\ stage = "idle" /\ status = "merge_queue" /\ lockOk
              /\ status' = "merging" /\ by' = "queue" /\ stage' = "claimed"
              /\ UNCHANGED <<live, lockOk, stopRec>>

QueueGit == /\ stage = "claimed" /\ status = "merging" /\ by = "queue" /\ lockOk
            /\ live' = live + 1 /\ stage' = "merged"
            /\ UNCHANGED <<status, by, lockOk, stopRec>>

QueueGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "queue"
                 /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                 /\ UNCHANGED <<live, lockOk, stopRec>>

QueueRecord == /\ stage = "merged" /\ status = "merging" /\ by = "queue"
               /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
               /\ UNCHANGED <<live, lockOk, stopRec>>

QueueSkip == /\ status = "merge_queue"
             /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

Undo == /\ status = "done"
        /\ status' = "parked" /\ live' = 0 /\ UNCHANGED <<by, stage, lockOk, stopRec>>

(* The autopilot stops a job: sign 1 or 2 may be tried again, sign 3 may not. *)
Park == /\ status = "ready"
        /\ status' = "parked" /\ stopRec' \in {"kind2", "legacy2", "missing2"} /\ UNCHANGED <<by, stage, live, lockOk>>

StopSign3 == /\ status = "ready"
             /\ status' = "parked" /\ stopRec' \in {"kind3", "legacy3", "missing3"} /\ UNCHANGED <<by, stage, live, lockOk>>

(* Try again: only a state file that says sign 1 or 2. It needs no check of main. *)
Reset == /\ status = "parked" /\ Retryable
         /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

(* Approve of a parked job, checked before lock-job: the same proof as Try again. A missing record is refused too. *)
Approve == /\ status = "parked" /\ Retryable
           /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

(* The generic transition route and voice refuse parked to ready, so there is no such action here. *)

Drop == /\ status \in {"parked", "paused", "ready", "inbox"}
        /\ status' = "dropped" /\ UNCHANGED <<by, stage, live, lockOk, stopRec>>

BreakLock == /\ lockOk /\ status \notin {"done", "merging"}
             /\ lockOk' = FALSE /\ UNCHANGED <<status, by, stage, live, stopRec>>

Relock == /\ ~lockOk /\ status \in {"verified", "ready"}
          /\ lockOk' = TRUE /\ UNCHANGED <<status, by, stage, live, stopRec>>

Next == \/ Promote \/ Verify \/ Pause \/ Wake
        \/ ButtonClaim \/ ButtonGit \/ ButtonGitFails \/ ButtonRecord
        \/ Enqueue \/ QueueClaim \/ QueueGit \/ QueueGitFails \/ QueueRecord \/ QueueSkip
        \/ Undo \/ Park \/ StopSign3 \/ Reset \/ Approve \/ Drop \/ BreakLock \/ Relock

MergedAtMostOnce == live <= 1
StatusMatchesMain == /\ status = "done" => live = 1
                     /\ status \in {"parked", "ready", "dropped", "verified", "merge_queue", "inbox", "paused"} => live = 0
                     /\ (status = "merging" /\ stage # "merged") => live = 0
ClaimIsOwned == (status = "merging") <=> (by # "none")

ButtonMergesOnlyWhenSafe ==
    [][ButtonGit => (status = "merging" /\ by = "button" /\ lockOk)]_vars
QueueMergesOnlyWhenClaimed ==
    [][QueueGit => (status = "merging" /\ by = "queue" /\ lockOk)]_vars
OnlyVerifiedIsEnqueued ==
    [][Enqueue => (status = "verified" /\ lockOk)]_vars
BoardRoutesLeaveMergesAlone ==
    [][(Park \/ StopSign3 \/ Reset \/ Approve \/ Drop) => status \notin {"merging", "merge_queue", "done"}]_vars
TryAgainNeverResetsSign3 ==
    [][(status = "parked" /\ status' = "ready") => ~Sign3]_vars
================================================================================
