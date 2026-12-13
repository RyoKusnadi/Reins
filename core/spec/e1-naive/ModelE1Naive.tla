---------------------------- MODULE ModelE1Naive ----------------------------
(* Part E1 with a naive Enqueue: it reads the guard in one step and writes *)
(* in a second step, with no lock held between them. Expected to FAIL: the *)
(* Merge button can claim the job in between.                              *)
EXTENDS Naturals

VARIABLES status, by, stage, live, lockOk, sign3, seen

vars == <<status, by, stage, live, lockOk, sign3, seen>>

TypeOK == /\ status \in {"inbox", "ready", "paused", "verified", "merge_queue", "merging", "done", "parked", "dropped"}
          /\ by \in {"none", "button", "queue"}
          /\ stage \in {"idle", "claimed", "merged"}
          /\ live \in 0..3
          /\ lockOk \in BOOLEAN
          /\ sign3 \in BOOLEAN
          /\ seen \in BOOLEAN

Init == /\ status \in {"inbox", "ready"} /\ by = "none" /\ stage = "idle"
        /\ live = 0 /\ lockOk = TRUE /\ sign3 = FALSE /\ seen = FALSE

Promote == /\ status = "inbox" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

Verify == /\ status = "ready" /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

Pause == /\ status = "ready" /\ status' = "paused" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

Wake == /\ status = "paused" /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

ButtonClaim == /\ stage = "idle" /\ status = "verified" /\ lockOk
               /\ status' = "merging" /\ by' = "button" /\ stage' = "claimed"
               /\ UNCHANGED <<live, lockOk, sign3, seen>>

ButtonGit == /\ stage = "claimed" /\ status = "merging" /\ by = "button" /\ lockOk
             /\ live' = live + 1 /\ stage' = "merged"
             /\ UNCHANGED <<status, by, lockOk, sign3, seen>>

ButtonGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "button"
                  /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                  /\ UNCHANGED <<live, lockOk, sign3, seen>>

ButtonRecord == /\ stage = "merged" /\ status = "merging" /\ by = "button"
                /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
                /\ UNCHANGED <<live, lockOk, sign3, seen>>

EnqueueRead == /\ ~seen /\ status = "verified" /\ lockOk
               /\ seen' = TRUE /\ UNCHANGED <<status, by, stage, live, lockOk, sign3>>

EnqueueWrite == /\ seen
                /\ status' = "merge_queue" /\ seen' = FALSE
                /\ UNCHANGED <<by, stage, live, lockOk, sign3>>

QueueClaim == /\ stage = "idle" /\ status = "merge_queue" /\ lockOk
              /\ status' = "merging" /\ by' = "queue" /\ stage' = "claimed"
              /\ UNCHANGED <<live, lockOk, sign3, seen>>

QueueGit == /\ stage = "claimed" /\ status = "merging" /\ by = "queue" /\ lockOk
            /\ live' = live + 1 /\ stage' = "merged"
            /\ UNCHANGED <<status, by, lockOk, sign3, seen>>

QueueGitFails == /\ stage = "claimed" /\ status = "merging" /\ by = "queue"
                 /\ status' = "verified" /\ by' = "none" /\ stage' = "idle"
                 /\ UNCHANGED <<live, lockOk, sign3, seen>>

QueueRecord == /\ stage = "merged" /\ status = "merging" /\ by = "queue"
               /\ status' = "done" /\ by' = "none" /\ stage' = "idle"
               /\ UNCHANGED <<live, lockOk, sign3, seen>>

QueueSkip == /\ status = "merge_queue"
             /\ status' = "verified" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

Undo == /\ status = "done"
        /\ status' = "parked" /\ live' = 0 /\ UNCHANGED <<by, stage, lockOk, sign3, seen>>

Park == /\ status = "ready"
        /\ status' = "parked" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

StopSign3 == /\ status = "ready"
             /\ status' = "parked" /\ sign3' = TRUE /\ UNCHANGED <<by, stage, live, lockOk, seen>>

Reset == /\ status = "parked" /\ ~sign3
         /\ status' = "ready" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

Drop == /\ status \in {"parked", "paused", "ready", "inbox"}
        /\ status' = "dropped" /\ UNCHANGED <<by, stage, live, lockOk, sign3, seen>>

BreakLock == /\ lockOk /\ status \notin {"done", "merging"}
             /\ lockOk' = FALSE /\ UNCHANGED <<status, by, stage, live, sign3, seen>>

Relock == /\ ~lockOk /\ status \in {"verified", "ready"}
          /\ lockOk' = TRUE /\ UNCHANGED <<status, by, stage, live, sign3, seen>>

Next == \/ Promote \/ Verify \/ Pause \/ Wake
        \/ ButtonClaim \/ ButtonGit \/ ButtonGitFails \/ ButtonRecord
        \/ EnqueueRead \/ EnqueueWrite \/ QueueClaim \/ QueueGit \/ QueueGitFails \/ QueueRecord \/ QueueSkip
        \/ Undo \/ Park \/ StopSign3 \/ Reset \/ Drop \/ BreakLock \/ Relock

MergedAtMostOnce == live <= 1
StatusMatchesMain == /\ status = "done" => live = 1
                     /\ status \in {"parked", "ready", "dropped", "verified", "merge_queue", "inbox", "paused"} => live = 0
                     /\ (status = "merging" /\ stage # "merged") => live = 0
ClaimIsOwned == (status = "merging") <=> (by # "none")
================================================================================
