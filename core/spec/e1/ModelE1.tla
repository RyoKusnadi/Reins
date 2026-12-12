------------------------------ MODULE ModelE1 -------------------------------
(* Part E1, guarded design. One job. The board routes the app gains:       *)
(* Enqueue, Park, Try again (Reset) and Drop, next to the Merge button and *)
(* the night-run queue. The git merge is never one step: a merge first     *)
(* claims the job (status merging), then touches main, then records done.  *)
(* Enqueue runs its guard and its write in one board lock section.         *)
EXTENDS Naturals

VARIABLES status, by, stage, live, lockOk, sign3

vars == <<status, by, stage, live, lockOk, sign3>>

TypeOK == /\ status \in {"inbox", "ready", "paused", "verified", "merge_queue", "merging", "done", "parked", "dropped"}
          /\ by \in {"none", "button", "queue"}
          /\ stage \in {"idle", "claimed", "merged"}
          /\ live \in 0..3
          /\ lockOk \in BOOLEAN
          /\ sign3 \in BOOLEAN

Init == /\ status \in {"inbox", "ready"} /\ by = "none" /\ stage = "idle"
        /\ live = 0 /\ lockOk = TRUE /\ sign3 = FALSE

Promote == /\ status = "inbox" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

Verify == /\ status = "ready" /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

Pause == /\ status = "ready" /\ status' = "paused" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

Wake == /\ status = "paused" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

ButtonClaim == /\ stage = "idle" /\ status = "verified" /\ lockOk
               /\ status' = "merging" /\ by' = "button" /\ stage' = "claimed"
               /\ UNCHANGED <<live, lockOk, sign3>>

ButtonGit == /\ stage = "claimed" /\ status = "merging" /\ by = "button" /\ lockOk
             /\ live' = live + 1 /\ stage' = "merged"
             /\ UNCHANGED <<status, by, lockOk, sign3>>

ButtonGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "button"
                  /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                  /\ UNCHANGED <<live, lockOk, sign3>>

ButtonRecord == /\ stage = "merged" /\ status = "merging" /\ by = "button"
                /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
                /\ UNCHANGED <<live, lockOk, sign3>>

(* The Enqueue route: the guard and the write are one step under the board lock. *)
Enqueue == /\ status = "verified" /\ lockOk
           /\ status' = "merge_queue" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

QueueClaim == /\ stage = "idle" /\ status = "merge_queue" /\ lockOk
              /\ status' = "merging" /\ by' = "queue" /\ stage' = "claimed"
              /\ UNCHANGED <<live, lockOk, sign3>>

QueueGit == /\ stage = "claimed" /\ status = "merging" /\ by = "queue" /\ lockOk
            /\ live' = live + 1 /\ stage' = "merged"
            /\ UNCHANGED <<status, by, lockOk, sign3>>

QueueGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "queue"
                 /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                 /\ UNCHANGED <<live, lockOk, sign3>>

QueueRecord == /\ stage = "merged" /\ status = "merging" /\ by = "queue"
               /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
               /\ UNCHANGED <<live, lockOk, sign3>>

QueueSkip == /\ status = "merge_queue"
             /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

Undo == /\ status = "done"
        /\ status' = "parked" /\ live' = 0 /\ UNCHANGED <<by, stage, lockOk, sign3>>

(* The autopilot stops a job: sign 1 or 2 may be tried again, sign 3 may not. *)
Park == /\ status = "ready"
        /\ status' = "parked" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

StopSign3 == /\ status = "ready"
             /\ status' = "parked" /\ sign3' = TRUE /\ UNCHANGED <<by, stage, live, lockOk>>

(* Try again: any parked job except a sign 3 one. It needs no check of main. *)
Reset == /\ status = "parked" /\ ~sign3
         /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

Drop == /\ status \in {"parked", "paused", "ready", "inbox"}
        /\ status' = "dropped" /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

BreakLock == /\ lockOk /\ status \notin {"done", "merging"}
             /\ lockOk' = FALSE /\ UNCHANGED <<status, by, stage, live, sign3>>

Relock == /\ ~lockOk /\ status \in {"verified", "ready"}
          /\ lockOk' = TRUE /\ UNCHANGED <<status, by, stage, live, sign3>>

Next == \/ Promote \/ Verify \/ Pause \/ Wake
        \/ ButtonClaim \/ ButtonGit \/ ButtonGitFails \/ ButtonRecord
        \/ Enqueue \/ QueueClaim \/ QueueGit \/ QueueGitFails \/ QueueRecord \/ QueueSkip
        \/ Undo \/ Park \/ StopSign3 \/ Reset \/ Drop \/ BreakLock \/ Relock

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
    [][(Park \/ StopSign3 \/ Reset \/ Drop) => status \notin {"merging", "merge_queue", "done"}]_vars
TryAgainNeverResetsSign3 ==
    [][Reset => ~sign3]_vars
================================================================================
